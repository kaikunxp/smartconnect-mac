import Foundation
import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Darwin
import Network
import ServiceManagement

/// Manages the bundled `smartconnectd` daemon, speaks JSON-RPC over its Unix control socket,
/// and supervises `smartconnect-files` for native macOS Phone storage mounting & Mac folder sharing.
@MainActor
final class DaemonClient: ObservableObject {
    @Published var status = PhoneStatus()
    @Published var selectedTab: SidebarTab = .overview
    @Published var daemonRunning = false
    @Published var apps: [PhoneApp] = []
    @Published var dismissedNotificationKeys: Set<String> = []
    @Published var mutedPackages: [String] = []
    @Published var smsThreads: [SmsThread] = []
    @Published var smsMessages: [String: [SmsMessage]] = [:]
    @Published var selectedSmsThreadId: String?
    @Published var lastActionMessage: String?
    @Published var isBusy = false
    @Published var phoneMounted = false
    @Published var phoneMounting = false
    @Published var sendingFiles = false
    @Published var hotspotActive = false
    @Published var pendingStreamApproval: String? = nil
    @Published var sharedFolderPath: String?
    @Published var sharingActive = false
    @Published var crossControlActive = false
    @Published var crossControlEdge: CrossControlEdge = .right
    @Published var webcamActive = false
    @Published var webcamQuality: WebcamQuality = .high
    @Published var webcamZoom: Int = 0
    @Published var secondDisplayActive = false
    @Published var hasScreenRecordingPermission = false
    @Published var hasAccessibilityPermission = false
    @Published var autoMountPhone: Bool = UserDefaults.standard.bool(forKey: "autoMountPhone") {
        didSet {
            UserDefaults.standard.set(autoMountPhone, forKey: "autoMountPhone")
            if autoMountPhone && status.connected && !phoneMounted {
                mountPhone()
            }
        }
    }
    @Published var syncFocusDND: Bool = {
        if UserDefaults.standard.object(forKey: "syncFocusDND") == nil { return true }
        return UserDefaults.standard.bool(forKey: "syncFocusDND")
    }() {
        didSet {
            UserDefaults.standard.set(syncFocusDND, forKey: "syncFocusDND")
        }
    }
    @Published var streamAndroidMessages: Bool = UserDefaults.standard.bool(forKey: "streamAndroidMessagesForRCS") {
        didSet {
            UserDefaults.standard.set(streamAndroidMessages, forKey: "streamAndroidMessagesForRCS")
        }
    }
    @Published var customDeviceName: String = UserDefaults.standard.string(forKey: "customDeviceName") ?? "" {
        didSet {
            UserDefaults.standard.set(customDeviceName, forKey: "customDeviceName")
        }
    }
    @Published var appearanceMode: String = UserDefaults.standard.string(forKey: "appearanceMode") ?? "system" {
        didSet {
            UserDefaults.standard.set(appearanceMode, forKey: "appearanceMode")
            applyAppearance()
        }
    }
    @Published var streamScaleMode: String = UserDefaults.standard.string(forKey: "streamScaleMode") ?? "retina" {
        didSet {
            UserDefaults.standard.set(streamScaleMode, forKey: "streamScaleMode")
        }
    }
    @Published var keepRunningInMenuBar: Bool = {
        if UserDefaults.standard.object(forKey: "keepRunningInMenuBar") == nil { return true }
        return UserDefaults.standard.bool(forKey: "keepRunningInMenuBar")
    }() {
        didSet {
            UserDefaults.standard.set(keepRunningInMenuBar, forKey: "keepRunningInMenuBar")
        }
    }
    @Published var startInMenuBar: Bool = UserDefaults.standard.bool(forKey: "startInMenuBar") {
        didSet {
            UserDefaults.standard.set(startInMenuBar, forKey: "startInMenuBar")
            if launchAtLogin {
                setLaunchAtLogin(true)
            }
        }
    }
    @Published var hideDockWhenClosed: Bool = {
        if UserDefaults.standard.object(forKey: "hideDockWhenClosed") == nil { return true }
        return UserDefaults.standard.bool(forKey: "hideDockWhenClosed")
    }() {
        didSet {
            UserDefaults.standard.set(hideDockWhenClosed, forKey: "hideDockWhenClosed")
        }
    }
    @Published var cachedWallpaperPath: String?
    @Published var launchAtLogin: Bool = false
    @Published var pairingSVGPath: String?
    @Published var showPairingSheet = false
    @Published var logs: [String] = []

    var effectiveDeviceName: String {
        let trimmed = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? status.displayName : trimmed
    }

    var effectiveWallpaperPath: String? {
        if let live = status.wallpaperPath, FileManager.default.fileExists(atPath: live) {
            return live
        }
        if let cached = cachedWallpaperPath, FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        return nil
    }

    private var savedWallpaperURL: URL {
        runtimeDir.deletingLastPathComponent().appendingPathComponent("last-wallpaper.img")
    }

    let bluetooth = BluetoothManager()
    let updater = UpdateManager()
    let runtimeDir: URL
    let socketPath: String
    let mirrorHostSocketPath: String
    let mountPointURL: URL

    private var daemonProcess: Process?
    private var mirrorHostProcess: Process?
    private var mountProcess: Process?
    private var shareProcess: Process?
    private var crossControlProcess: Process?
    private var webcamProcess: Process?
    private var displayProcess: Process?
    private var subscribeTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var clipboardTask: Task<Void, Never>?
    private var focusDNDTask: Task<Void, Never>?
    private var autoMountTask: Task<Void, Never>?
    private var streamApprovalTask: Task<Void, Never>?
    private var lastDNDState: Bool?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var smsDebounceTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var daemonRestartTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied = false
    private var wakeObservers: [NSObjectProtocol] = []
    private var isShuttingDown = false
    private var userManuallyDisconnected = false
    private var daemonCrashCount = 0
    private var updaterCancellable: AnyCancellable?
    private var markedReadSmsIds: Set<Int64> = []
    private var locallyReadThreadTimestamps: [String: Int64] = [:]
    private var hasAttemptedStartupConnect = false

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/dev.smartconnect.mac.plist")
    }

    init() {
        let fm = FileManager.default
        let appSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SmartConnect")
        let runDir = appSupport.appendingPathComponent("run")
        try? fm.createDirectory(at: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.runtimeDir = runDir
        self.socketPath = runDir.appendingPathComponent("smartconnectd.sock").path
        self.mirrorHostSocketPath = runDir.appendingPathComponent("smartconnect-mirror.sock").path
        self.mountPointURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Phone")
        self.launchAtLogin = SMAppService.mainApp.status == .enabled || fm.fileExists(atPath: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/dev.smartconnect.mac.plist").path)
        let savedWP = appSupport.appendingPathComponent("last-wallpaper.img").path
        if fm.fileExists(atPath: savedWP) {
            self.cachedWallpaperPath = savedWP
        }
        self.updaterCancellable = self.updater.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func applyAppearance() {
        switch appearanceMode {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }

    func iconCacheDirectory() -> URL {
        let fm = FileManager.default
        if let xdg = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg).appendingPathComponent("smartconnect-linux/app-icons")
        }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/smartconnect-linux/app-icons")
    }

    func iconCacheSummary() -> String {
        let dir = iconCacheDirectory()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles) else {
            return "Empty"
        }
        var total: Int64 = 0
        for f in files {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        let formatted = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "\(files.count) icons (\(formatted))"
    }

    func clearIconCache() {
        let fm = FileManager.default
        let dir = iconCacheDirectory()
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files {
                try? fm.removeItem(at: f)
            }
        }
        lastActionMessage = "Cleared cached app icons"
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            do {
                try SMAppService.mainApp.register()
                launchAtLogin = true
                lastActionMessage = "Smart Connect will start automatically at login"
                return
            } catch {
                // Fallback for ad-hoc signed / local builds: standard user LaunchAgent.
                let appPath = Bundle.main.bundleURL.path
                let extraArgs = startInMenuBar
                    ? "\n                        <string>--args</string>\n                        <string>--background</string>"
                    : ""
                let plist = """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0">
                <dict>
                    <key>Label</key>
                    <string>dev.smartconnect.mac</string>
                    <key>ProgramArguments</key>
                    <array>
                        <string>/usr/bin/open</string>
                        <string>-a</string>
                        <string>\(appPath)</string>\(extraArgs)
                    </array>
                    <key>RunAtLoad</key>
                    <true/>
                </dict>
                </plist>
                """
                do {
                    try fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try plist.write(to: launchAgentURL, atomically: true, encoding: .utf8)
                    launchAtLogin = true
                    lastActionMessage = "Start on Login enabled (LaunchAgent)"
                } catch {
                    launchAtLogin = false
                    lastActionMessage = "Failed to enable Start on Login: \(error.localizedDescription)"
                }
            }
        } else {
            try? SMAppService.mainApp.unregister()
            try? fm.removeItem(at: launchAgentURL)
            launchAtLogin = false
            lastActionMessage = "Start on Login disabled"
        }
    }

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        applyAppearance()
        bluetooth.startPeripheral()
        NotificationManager.shared.configure()
        NotificationManager.shared.onReply = { [weak self] key, text in
            Task { @MainActor in
                await self?.replyToNotification(key: key, text: text)
            }
        }
        NotificationManager.shared.onMute = { [weak self] pkg in
            Task { @MainActor in
                await self?.setMuted(pkg: pkg, mute: true)
            }
        }
        NotificationManager.shared.onAction = { [weak self] key, service, actionId in
            Task { @MainActor in
                await self?.invokeNotificationAction(key: key, service: service, actionId: actionId)
            }
        }

        launchDaemonIfNeeded()
        startSubscribeLoop()
        startWatchLoop()
        startPersistenceMonitors()
        startNativeClipboardMonitor()
        startFocusDNDMonitor()
        refreshPermissions()
        updater.checkOnLaunchIfNeeded()
    }

    func refreshPermissions() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    func requestScreenRecordingPermission() {
        let granted = CGRequestScreenCaptureAccess()
        refreshPermissions()
        if !granted {
            lastActionMessage = "Enable Smart Connect in System Settings → Privacy & Security → Screen & System Audio Recording."
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func requestAccessibilityPermission() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let granted = AXIsProcessTrustedWithOptions(opts)
        refreshPermissions()
        if !granted {
            lastActionMessage = "Enable Smart Connect in System Settings → Privacy & Security → Accessibility."
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Zero-subprocess native macOS clipboard watcher using `NSPasteboard.general.changeCount`.
    private func startNativeClipboardMonitor() {
        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        clipboardTask?.cancel()
        clipboardTask = Task { [weak self] in
            let concealedTypes: Set<NSPasteboard.PasteboardType> = [
                NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
                NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
                NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
                NSPasteboard.PasteboardType("com.agilebits.onepassword"),
            ]
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let pb = NSPasteboard.general
                let cc = pb.changeCount
                guard cc != self.lastPasteboardChangeCount else { continue }
                self.lastPasteboardChangeCount = cc
                guard self.status.connected else { continue }
                if let types = pb.types, !concealedTypes.isDisjoint(with: types) {
                    continue
                }
                if let text = pb.string(forType: .string), !text.isEmpty {
                    _ = await self.sendJSON(["cmd": "clipboard_push", "text": text])
                } else if let pngData = pb.data(forType: .png), !pngData.isEmpty, pngData.count <= 10 * 1024 * 1024 {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("sc-clip-\(UUID().uuidString).png")
                    if (try? pngData.write(to: tmp)) != nil {
                        _ = await self.sendJSON(["cmd": "clipboard_push_image", "mime": "image/png", "path": tmp.path])
                    }
                } else if let tiffData = pb.data(forType: .tiff),
                          let rep = NSBitmapImageRep(data: tiffData),
                          let pngData = rep.representation(using: .png, properties: [:]),
                          !pngData.isEmpty, pngData.count <= 10 * 1024 * 1024 {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("sc-clip-\(UUID().uuidString).png")
                    if (try? pngData.write(to: tmp)) != nil {
                        _ = await self.sendJSON(["cmd": "clipboard_push_image", "mime": "image/png", "path": tmp.path])
                    }
                }
            }
        }
    }

    /// Detects macOS Focus / Do Not Disturb state and syncs `dndState` (svc 25 cmd 6) to the phone.
    private func startFocusDNDMonitor() {
        focusDNDTask?.cancel()
        focusDNDTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.syncFocusDND, self.status.connected else { continue }
                let dnd = Self.isMacFocusDNDActive()
                if self.lastDNDState != dnd {
                    self.lastDNDState = dnd
                    _ = await self.sendJSON([
                        "cmd": "send",
                        "service": 25,
                        "data": ["cmd": 6, "dndState": dnd ? 1 : 0]
                    ])
                    self.appendLog("Focus/DND sync → phone: \(dnd ? "ON (pausing alerts)" : "OFF")")
                }
            }
        }
    }

    private static func isMacFocusDNDActive() -> Bool {
        // Check macOS Focus Assertions.json (macOS 12+)
        let assertionsURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")
        if let data = try? Data(contentsOf: assertionsURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let entries = root["data"] as? [[String: Any]],
           let first = entries.first,
           let records = first["storeAssertionRecords"] as? [[String: Any]],
           !records.isEmpty {
            return true
        }
        return false
    }

    private func startPersistenceMonitors() {
        // 1. Cleanly unmount before sleep & auto-reconnect when Mac wakes from sleep or display wakes.
        let wsCenter = NSWorkspace.shared.notificationCenter
        let willSleep = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.phoneMounted == true || self?.mountProcess?.isRunning == true {
                    self?.unmountPhone()
                }
            }
        }
        let didWake = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleAutoReconnect(reason: "Mac woke from sleep", delaySeconds: 2.5)
            }
        }
        let screensWake = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleAutoReconnect(reason: "Display woke", delaySeconds: 1.5)
            }
        }
        let didBecomeActive = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
        wakeObservers = [willSleep, didWake, screensWake, didBecomeActive]

        // 2. Auto-reconnect when Wi-Fi / LAN becomes available or changes.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor in
                guard let self else { return }
                let transitionedUp = satisfied && !self.lastPathSatisfied
                self.lastPathSatisfied = satisfied
                if transitionedUp {
                    self.scheduleAutoReconnect(reason: "Network connected", delaySeconds: 2.0)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.smartconnect.netmonitor", qos: .utility))
        self.pathMonitor = monitor
    }

    /// Schedules a gentle backoff auto-reconnect loop unless the user manually clicked Disconnect.
    func scheduleAutoReconnect(reason: String, delaySeconds: Double = 2.0) {
        guard !isShuttingDown, !userManuallyDisconnected, status.paired, !status.connected else { return }
        reconnectTask?.cancel()
        appendLog("Auto-reconnect scheduled (\(reason))")
        reconnectTask = Task { [weak self] in
            let delays: [Double] = [delaySeconds, 10.0, 20.0, 45.0, 60.0]
            for (idx, wait) in delays.enumerated() {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                if self.isShuttingDown || self.userManuallyDisconnected || !self.status.paired || self.status.connected {
                    return
                }
                if !self.daemonRunning {
                    self.launchDaemonIfNeeded()
                    continue
                }
                self.appendLog("Auto-reconnect attempt \(idx + 1) (\(reason))…")
                _ = await self.sendCommand("connect")
            }
        }
    }

    func shutdown() {
        isShuttingDown = true
        subscribeTask?.cancel()
        watchTask?.cancel()
        clipboardTask?.cancel()
        focusDNDTask?.cancel()
        autoMountTask?.cancel()
        reconnectTask?.cancel()
        daemonRestartTask?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        for obs in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            NotificationCenter.default.removeObserver(obs)
        }
        wakeObservers.removeAll()
        if let p = mountProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let p = shareProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let p = crossControlProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let p = webcamProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let p = displayProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let p = mirrorHostProcess, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: mirrorHostSocketPath)
        if let p = daemonProcess, p.isRunning {
            p.terminate()
        }
    }

    private func helperURL(named name: String) -> URL? {
        let fm = FileManager.default
        // 1. Inside .app/Contents/MacOS/
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let candidate = execDir.appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        // 2. Adjacent Cargo release/debug target during development
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for rel in [
            "target/release/\(name)",
            "../target/release/\(name)",
            "target/debug/\(name)",
            "../target/debug/\(name)"
        ] {
            let candidate = cwd.appendingPathComponent(rel).standardized
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        // 3. Fallback absolute workspace path
        let workspaceBin = URL(fileURLWithPath: "/Users/joeypesante/Antigravity/smartconnect-mac/target/release/\(name)")
        if fm.isExecutableFile(atPath: workspaceBin.path) {
            return workspaceBin
        }
        return nil
    }

    private func launchDaemonIfNeeded() {
        // Check if a daemon is already listening on our socket
        if testSocketConnect(path: socketPath) {
            appendLog("Attached to existing smartconnectd at \(socketPath)")
            daemonRunning = true
            return
        }
        guard let bin = helperURL(named: "smartconnectd") else {
            appendLog("ERROR: smartconnectd binary not found")
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = []
        var env = bundledEnvironment()
        env["RUST_LOG"] = "info"
        env["NO_COLOR"] = "1"
        env["SMARTCONNECT_NATIVE_CLIPBOARD"] = "1"
        if let addr = bluetooth.localAddress {
            env["SMARTCONNECT_BLE_ADDRESS"] = addr
        }
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
            let lines = str.components(separatedBy: .newlines).filter { !$0.isEmpty }
            Task { @MainActor in
                for line in lines {
                    self?.appendLog(line)
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self, !self.isShuttingDown else { return }
                self.daemonProcess = nil
                self.daemonRunning = false
                self.daemonCrashCount += 1
                let backoff = min(Double(self.daemonCrashCount) * 1.5, 5.0)
                self.appendLog("smartconnectd exited unexpectedly (code \(terminated.terminationStatus)); restarting in \(String(format: "%.1f", backoff))s…")
                self.daemonRestartTask?.cancel()
                self.daemonRestartTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                    guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                    self.launchDaemonIfNeeded()
                }
            }
        }

        do {
            try proc.run()
            self.daemonProcess = proc
            appendLog("Launched smartconnectd (pid \(proc.processIdentifier))")
        } catch {
            appendLog("Failed to launch smartconnectd: \(error.localizedDescription)")
        }
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
    }

    // MARK: - Control Socket Commands

    func requestPairingQR() async {
        isBusy = true
        defer { isBusy = false }
        if let resp = await sendCommand("pair") {
            if let qr = resp["qr"] as? String, !qr.isEmpty {
                pairingSVGPath = qr
                showPairingSheet = true
            }
            if let msg = resp["message"] as? String {
                lastActionMessage = msg
            }
        }
    }

    func connectPhone() async {
        userManuallyDisconnected = false
        reconnectTask?.cancel()
        isBusy = true
        defer { isBusy = false }
        if let resp = await sendCommand("connect"), let msg = resp["message"] as? String {
            lastActionMessage = msg
        }
    }

    func disconnectPhone() async {
        userManuallyDisconnected = true
        reconnectTask?.cancel()
        if phoneMounted || mountProcess?.isRunning == true {
            unmountPhone()
        }
        isBusy = true
        defer { isBusy = false }
        if let resp = await sendCommand("disconnect"), let msg = resp["message"] as? String {
            lastActionMessage = msg
        }
    }

    var visibleNotifications: [PhoneNotification] {
        status.notifications.filter { !dismissedNotificationKeys.contains($0.key) }
    }

    func dismissNotification(key: String) {
        dismissedNotificationKeys.insert(key)
        NotificationManager.shared.remove(key: key)
    }

    func clearAllNotifications() {
        for n in status.notifications {
            dismissedNotificationKeys.insert(n.key)
            NotificationManager.shared.remove(key: n.key)
        }
    }

    func replyToNotification(key: String, text: String) async {
        let payload: [String: Any] = ["cmd": "reply", "key": key, "text": text]
        if let resp = await sendJSON(payload), let msg = resp["message"] as? String {
            lastActionMessage = msg
        }
    }

    func invokeNotificationAction(notif: PhoneNotification, actionId: Int) async {
        await invokeNotificationAction(key: notif.key, service: notif.service, actionId: actionId)
    }

    func invokeNotificationAction(key: String, service: Int, actionId: Int) async {
        let payload: [String: Any] = [
            "cmd": "send",
            "service": service,
            "data": [
                "cmd": 0,
                "event": 1,
                "key": key,
                "version": "1.0",
                "data": ["action_id": actionId]
            ]
        ]
        if let resp = await sendJSON(payload), let msg = resp["message"] as? String {
            lastActionMessage = msg
        }
    }

    func refreshMuted() async {
        if let resp = await sendJSON(["cmd": "notif_mute"]),
           let list = resp["muted"] as? [String] {
            mutedPackages = list
        }
    }

    func setMuted(pkg: String, mute: Bool) async {
        let payload: [String: Any] = ["cmd": "notif_mute", "pkg": pkg, "mute": mute]
        if let resp = await sendJSON(payload), let list = resp["muted"] as? [String] {
            mutedPackages = list
        }
    }

    func requestAppList() async {
        // Service 17 cmd 2 requests the phone to resend its app list + FEX icon archive.
        let payload: [String: Any] = [
            "cmd": "send",
            "service": 17,
            "data": ["cmd": 2, "ver": "1"]
        ]
        _ = await sendJSON(payload)
    }

    func loadSmsThreads() async {
        // First call triggers the phone sync (fire-and-forget); parse immediate cache then re-poll.
        if let resp = await sendJSON(["cmd": "sms_threads"]) {
            applySmsThreads(from: resp)
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let state = await sendJSON(["cmd": "sms_state"]) {
                applySmsThreads(from: state)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if let state = await sendJSON(["cmd": "sms_state"]) {
                applySmsThreads(from: state)
            }
        }
    }

    private func applySmsThreads(from resp: [String: Any]) {
        guard let rawThreads = resp["threads"] as? [[String: Any]] else { return }
        smsThreads = rawThreads.compactMap { t in
            let id = (t["thread"] as? String) ?? "\(t["thread"] ?? "")"
            guard !id.isEmpty else { return nil }
            let address = (t["address"] as? String) ?? ""
            let nameRaw = (t["name"] as? String) ?? ""
            let name = nameRaw.isEmpty ? (address.isEmpty ? id : address) : nameRaw
            let snippet = (t["last_body"] as? String) ?? ""
            let unreadCount = (t["unread"] as? Int) ?? 0
            let ts = (t["last_date"] as? Int64) ?? 0
            let locallyRead = (locallyReadThreadTimestamps[id] ?? -1) >= ts && ts > 0
            return SmsThread(id: id, name: name, address: address, snippet: snippet, unread: unreadCount > 0 && !locallyRead, timestamp: ts)
        }
    }

    func loadSmsThread(id: String, cachedOnly: Bool = false) async {
        var payload: [String: Any] = ["cmd": "sms_thread", "thread": id]
        if cachedOnly {
            payload["cached"] = true
        }
        if let resp = await sendJSON(payload) {
            applySmsMessages(threadId: id, from: resp, markRead: selectedSmsThreadId == id)
        }
    }

    private func applySmsMessages(threadId: String, from resp: [String: Any], markRead: Bool) {
        guard let rawMsgs = resp["messages"] as? [[String: Any]] else { return }
        var unreadToMark: [(id: Int64, kind: Int)] = []
        let parsed: [SmsMessage] = rawMsgs.enumerated().map { idx, m in
            let numericId = (m["id"] as? Int64) ?? (m["id"] as? Int).map(Int64.init)
            let mid = numericId.map(String.init) ?? "\(idx)"
            let body = (m["body"] as? String) ?? ""
            let msgType = (m["message_type"] as? Int) ?? 1
            let kind = (m["kind"] as? Int) ?? 1
            let isRead = (m["read"] as? Bool) ?? ((m["read"] as? Int).map { $0 != 0 } ?? true)
            let ts = (m["date"] as? Int64) ?? 0
            if markRead && !isRead, let nid = numericId, !markedReadSmsIds.contains(nid) {
                unreadToMark.append((id: nid, kind: kind))
            }
            return SmsMessage(id: mid, body: body, isIncoming: msgType == 1, timestamp: ts)
        }
        smsMessages[threadId] = parsed

        if markRead, let idx = smsThreads.firstIndex(where: { $0.id == threadId }) {
            let t = smsThreads[idx]
            let latestTs = max(t.timestamp, parsed.last?.timestamp ?? 0)
            if latestTs > 0 {
                locallyReadThreadTimestamps[threadId] = latestTs
            }
            if t.unread {
                smsThreads[idx] = SmsThread(
                    id: t.id,
                    name: t.name,
                    address: t.address,
                    snippet: t.snippet,
                    unread: false,
                    timestamp: t.timestamp
                )
            }
        }

        if !unreadToMark.isEmpty {
            for item in unreadToMark {
                markedReadSmsIds.insert(item.id)
            }
            appendLog("Marking \(unreadToMark.count) message(s) as read in thread \(threadId)")
            Task {
                for item in unreadToMark {
                    _ = await sendJSON(["cmd": "sms_mark_read", "id": item.id, "kind": item.kind])
                }
            }
        }
    }

    func sendSms(to address: String, body: String, threadId: String) async {
        // Optimistically append the outgoing bubble so the UI updates immediately.
        let optimistic = SmsMessage(
            id: "pending-\(UUID().uuidString)",
            body: body,
            isIncoming: false,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )
        var existing = smsMessages[threadId] ?? []
        existing.append(optimistic)
        smsMessages[threadId] = existing

        let payload: [String: Any] = ["cmd": "sms_send", "number": address, "text": body]
        if let resp = await sendJSON(payload), let msg = resp["message"] as? String {
            lastActionMessage = msg
        }

        // Single delayed sync to pick up the sent confirmation from the phone.
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await loadSmsThread(id: threadId, cachedOnly: false)
        }
    }

    private func bundledEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["XDG_RUNTIME_DIR"] = runtimeDir.path
        if let contentsURL = Bundle.main.bundleURL.appendingPathComponent("Contents") as URL? {
            let plugins = contentsURL.appendingPathComponent("Resources/gstreamer-1.0").path
            let scanner = contentsURL.appendingPathComponent("Helpers/gst-plugin-scanner").path
            if FileManager.default.fileExists(atPath: plugins) {
                env["GST_PLUGIN_PATH_1_0"] = plugins
                env["GST_PLUGIN_SYSTEM_PATH_1_0"] = plugins
                env["GST_PLUGIN_SYSTEM_PATH"] = plugins
                env["GST_REGISTRY_FORK"] = "no"
                env["SMARTCONNECT_MIRROR_RESIZE"] = "1"
                env["SMARTCONNECT_MIRROR_SCALE"] = streamScaleMode
            }
            if FileManager.default.isExecutableFile(atPath: scanner) {
                env["GST_PLUGIN_SCANNER_1_0"] = scanner
                env["GST_PLUGIN_SCANNER"] = scanner
            }
            let cacheDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/SmartConnect")
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            env["GST_REGISTRY_1_0"] = cacheDir.appendingPathComponent("gst-registry.bin").path
        }
        return env
    }

    // MARK: - Mirror, Multi-Session App Streaming & Cross Control

    /// Ensures a single healthy on-demand `smartconnect-mirror --host --auto-exit` process is running
    /// before launching any stream, cleaning up stale sockets/dead processes automatically.
    private func ensureMirrorHostReady() async -> Bool {
        guard status.connected else {
            lastActionMessage = "Connect your phone before launching a stream"
            return false
        }
        // 1. Check if an existing stream host is already healthy and answering its control socket.
        if let resp = await sendMirrorHostJSON(["cmd": "sessions"]),
           (resp["ok"] as? Bool) == true {
            return true
        }
        // 2. Clean up any stale socket or dead/unresponsive host process from a previous crash.
        if let p = mirrorHostProcess {
            if p.isRunning {
                p.terminate()
            }
            mirrorHostProcess = nil
        }
        if FileManager.default.fileExists(atPath: mirrorHostSocketPath) {
            try? FileManager.default.removeItem(atPath: mirrorHostSocketPath)
        }
        // 3. Spawn a fresh on-demand multi-session host that auto-exits when its last window closes.
        guard let bin = helperURL(named: "smartconnect-mirror") else {
            lastActionMessage = "smartconnect-mirror binary not found"
            return false
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--host", "--auto-exit", "--resize"]
        proc.environment = bundledEnvironment()
        attachProcessLogs(proc, prefix: "mirror-host")
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.mirrorHostProcess = nil
            }
        }
        do {
            try proc.run()
            self.mirrorHostProcess = proc
        } catch {
            lastActionMessage = "Failed to start stream host: \(error.localizedDescription)"
            return false
        }
        // 4. Wait up to 3 seconds for the control socket to accept health-check requests.
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !proc.isRunning {
                lastActionMessage = "Stream host exited unexpectedly during startup"
                return false
            }
            if let resp = await sendMirrorHostJSON(["cmd": "sessions"]),
               (resp["ok"] as? Bool) == true {
                return true
            }
        }
        lastActionMessage = "Timed out waiting for stream host to become ready"
        return false
    }

    private func sendMirrorHostJSON(_ dict: [String: Any]) async -> [String: Any]? {
        guard let raw = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: raw, encoding: .utf8) else { return nil }
        let sockPath = self.mirrorHostSocketPath
        return await Task.detached(priority: .userInitiated) {
            guard let fd = openUnixSocket(path: sockPath) else { return nil }
            defer { Darwin.close(fd) }
            guard writeLine(fd: fd, line: "\(str)\n"),
                  let reply = readSingleLine(fd: fd),
                  let data = reply.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return json
        }.value
    }

    private func beginWaitingForStreamApproval(label: String, targetPkg: String) {
        streamApprovalTask?.cancel()
        pendingStreamApproval = label
        streamApprovalTask = Task { [weak self] in
            // Poll the mirror host's session list every 400ms (up to 25s) and auto-dismiss
            // the prompt as soon as the phone accepts and the stream session appears.
            for _ in 0..<62 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.status.connected else {
                    self.pendingStreamApproval = nil
                    return
                }
                if let resp = await self.sendMirrorHostJSON(["cmd": "sessions"]),
                   let sessions = resp["sessions"] as? [[String: Any]] {
                    let matched = sessions.contains { ($0["pkg"] as? String) == targetPkg }
                    if matched {
                        self.pendingStreamApproval = nil
                        return
                    }
                } else {
                    // Mirror host exited or rejected
                    self.pendingStreamApproval = nil
                    return
                }
            }
            if !Task.isCancelled {
                self?.pendingStreamApproval = nil
            }
        }
    }

    func dismissStreamApproval() {
        streamApprovalTask?.cancel()
        pendingStreamApproval = nil
    }

    func startMirror(desktop: Bool = false) {
        Task {
            guard await ensureMirrorHostReady() else { return }
            let cmd = desktop ? "desktop" : "mirror"
            if let resp = await sendMirrorHostJSON(["cmd": cmd]) {
                let ok = (resp["ok"] as? Bool) ?? false
                let msg = resp["message"] as? String
                lastActionMessage = ok
                    ? (msg == "requested" ? (desktop ? "Launching Ready For Desktop…" : "Launching phone screen mirror…") : (msg ?? "Stream ready"))
                    : (msg ?? "Could not start stream")
                if ok && msg == "requested" {
                    beginWaitingForStreamApproval(
                        label: desktop ? "Ready For Desktop" : "Phone Screen Mirror",
                        targetPkg: cmd
                    )
                }
            } else {
                lastActionMessage = "Failed to communicate with stream host"
            }
        }
    }

    func launchAndroidMessages() {
        // Run the exact phone app named "Messages" (same as clicking it in the Apps tab).
        if let byName = apps.first(where: { $0.name.localizedCaseInsensitiveCompare("Messages") == .orderedSame }) {
            launchPhoneApp(byName)
            return
        }
        // Fallback: check cached ~/.cache/smartconnect/apps.json if live app list hasn't arrived yet.
        let cacheURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/smartconnect/apps.json")
        if let data = try? Data(contentsOf: cacheURL),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let match = list.first(where: { ($0["name"] as? String)?.localizedCaseInsensitiveCompare("Messages") == .orderedSame }) {
            let app = PhoneApp(
                pkg: match["pkg"] as? String ?? "com.google.android.apps.messaging",
                name: match["name"] as? String ?? "Messages",
                cmp: match["cmp"] as? String ?? "",
                iconName: match["iconName"] as? String ?? "",
                userId: match["userId"] as? Int ?? 0
            )
            launchPhoneApp(app)
            return
        }
        let fallback = PhoneApp(
            pkg: "com.google.android.apps.messaging",
            name: "Messages",
            cmp: "com.google.android.apps.messaging.ui.ConversationListActivity",
            iconName: "",
            userId: 0
        )
        launchPhoneApp(fallback)
    }

    func launchPhoneApp(_ app: PhoneApp) {
        Task {
            guard await ensureMirrorHostReady() else { return }
            var req: [String: Any] = ["cmd": "app", "pkg": app.pkg]
            if !app.cmp.isEmpty {
                req["cmp"] = app.cmp
            }
            if let resp = await sendMirrorHostJSON(req) {
                let ok = (resp["ok"] as? Bool) ?? false
                let msg = resp["message"] as? String
                lastActionMessage = ok
                    ? (msg == "requested" ? "Streaming \(app.name)…" : "\(app.name): \(msg ?? "focused")")
                    : "Failed to stream \(app.name): \(msg ?? "unknown error")"
                if ok && msg == "requested" {
                    beginWaitingForStreamApproval(label: app.name, targetPkg: app.pkg)
                }
            } else {
                lastActionMessage = "Failed to reach stream host for \(app.name)"
            }
        }
    }

    func toggleCrossControl() {
        if crossControlActive {
            stopCrossControl()
        } else {
            startCrossControl()
        }
    }

    func startCrossControl() {
        refreshPermissions()
        guard hasAccessibilityPermission else {
            requestAccessibilityPermission()
            return
        }
        guard let bin = helperURL(named: "smartconnect-crosscontrol") else {
            lastActionMessage = "smartconnect-crosscontrol binary not found"
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--edge", crossControlEdge.rawValue]
        proc.environment = bundledEnvironment()
        attachProcessLogs(proc, prefix: "crosscontrol")
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.crossControlActive = false
                self?.crossControlProcess = nil
            }
        }
        do {
            try proc.run()
            self.crossControlProcess = proc
            self.crossControlActive = true
            lastActionMessage = "Cross Control armed on \(crossControlEdge.label) edge (⌃⌥⎋ to release)"
        } catch {
            lastActionMessage = "Failed to start Cross Control: \(error.localizedDescription)"
        }
    }

    func stopCrossControl() {
        if let p = crossControlProcess, p.isRunning {
            p.terminate()
        }
        crossControlActive = false
        lastActionMessage = "Cross Control disarmed"
    }

    // MARK: - Phone as Webcam (`smartconnect-webcam`)

    func toggleWebcam() {
        if webcamActive {
            stopWebcam()
        } else {
            startWebcam()
        }
    }

    func startWebcam() {
        guard let bin = helperURL(named: "smartconnect-webcam") else {
            lastActionMessage = "smartconnect-webcam binary not found"
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--start", "--output", "window", "--quality", webcamQuality.rawValue]
        proc.environment = bundledEnvironment()
        attachProcessLogs(proc, prefix: "webcam")
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.webcamActive = false
                self?.webcamProcess = nil
            }
        }
        do {
            try proc.run()
            self.webcamProcess = proc
            self.webcamActive = true
            lastActionMessage = "Starting phone webcam (\(webcamQuality.rawValue))…"
        } catch {
            lastActionMessage = "Failed to start webcam: \(error.localizedDescription)"
        }
    }

    func stopWebcam() {
        if let p = webcamProcess, p.isRunning {
            p.terminate()
        } else if let bin = helperURL(named: "smartconnect-webcam") {
            let stopProc = Process()
            stopProc.executableURL = bin
            stopProc.arguments = ["--stop"]
            stopProc.environment = bundledEnvironment()
            try? stopProc.run()
        }
        webcamActive = false
        lastActionMessage = "Webcam stopped"
    }

    func runWebcamControl(_ args: [String], label: String) {
        guard let bin = helperURL(named: "smartconnect-webcam") else { return }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        proc.environment = bundledEnvironment()
        attachProcessLogs(proc, prefix: "webcam")
        do {
            try proc.run()
            lastActionMessage = label
        } catch {
            lastActionMessage = "Webcam control failed: \(error.localizedDescription)"
        }
    }

    func webcamSwitchCamera() {
        runWebcamControl(["--switch-camera"], label: "Switched phone camera")
    }

    func webcamToggleTorch() {
        runWebcamControl(["--torch"], label: "Toggled phone flashlight")
    }

    func webcamSetZoom(_ level: Int) {
        webcamZoom = level
        runWebcamControl(["--zoom", "\(level)"], label: "Set webcam zoom to \(level)x")
    }

    // MARK: - Wireless Second Display (`smartconnect-display`)

    func toggleSecondDisplay() {
        if secondDisplayActive {
            stopSecondDisplay()
        } else {
            startSecondDisplay(extend: false)
        }
    }

    func startSecondDisplay(extend: Bool = false) {
        guard status.connected else {
            lastActionMessage = "Connect your phone before starting Second Display"
            return
        }
        refreshPermissions()
        guard hasScreenRecordingPermission else {
            requestScreenRecordingPermission()
            return
        }
        guard let bin = helperURL(named: "smartconnect-display") else {
            lastActionMessage = "smartconnect-display binary not found"
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = [extend ? "--extend" : "--mirror", "--native", "--fps", "60", "--bitrate", "12000"]
        proc.environment = bundledEnvironment()
        attachProcessLogs(proc, prefix: "display")
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.secondDisplayActive = false
                self?.displayProcess = nil
            }
        }
        do {
            try proc.run()
            self.displayProcess = proc
            self.secondDisplayActive = true
            lastActionMessage = "Streaming Mac display to phone (accept on phone if prompted)…"
        } catch {
            lastActionMessage = "Failed to start Second Display: \(error.localizedDescription)"
        }
    }

    func stopSecondDisplay() {
        if let p = displayProcess, p.isRunning {
            p.terminate()
        }
        secondDisplayActive = false
        lastActionMessage = "Second Display stopped"
    }

    private func attachProcessLogs(_ proc: Process, prefix: String) {
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                for line in str.components(separatedBy: .newlines) where !line.isEmpty {
                    self?.appendLog("[\(prefix)] \(line)")
                }
            }
        }
    }

    // MARK: - Native Files Mount & Share (`smartconnect-files`)

    func toggleMountPhone() {
        if phoneMounted {
            unmountPhone()
        } else {
            mountPhone()
        }
    }

    func mountPhone(openInFinder: Bool = false) {
        if phoneMounted {
            if openInFinder { revealPhoneInFinder() }
            return
        }
        if let p = mountProcess, p.isRunning {
            return
        }
        guard status.connected else {
            lastActionMessage = "Connect your phone before mounting storage"
            return
        }
        guard let bin = helperURL(named: "smartconnect-files") else {
            lastActionMessage = "smartconnect-files binary not found"
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["mount", "--mountpoint", mountPointURL.path]
        var env = ProcessInfo.processInfo.environment
        env["XDG_RUNTIME_DIR"] = runtimeDir.path
        proc.environment = env

        var lastErrorLine: String?
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                for line in str.components(separatedBy: .newlines) where !line.isEmpty {
                    self?.appendLog("[files] \(line)")
                    if line.contains("mounted natively") {
                        self?.phoneMounting = false
                        self?.phoneMounted = true
                        self?.lastActionMessage = "Mounted phone storage at ~/Phone"
                        if openInFinder {
                            self?.revealPhoneInFinder()
                        }
                    } else if line.contains("Error:") || line.contains("failed") {
                        lastErrorLine = line
                    }
                }
            }
        }
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                let wasMounted = self?.phoneMounted ?? false
                self?.phoneMounting = false
                self?.phoneMounted = false
                self?.mountProcess = nil
                if !wasMounted && terminated.terminationStatus != 0 {
                    self?.lastActionMessage = lastErrorLine ?? "Mount failed (exit \(terminated.terminationStatus))"
                }
            }
        }

        do {
            try proc.run()
            self.mountProcess = proc
            self.phoneMounting = true
            lastActionMessage = "Mounting phone storage at ~/Phone…"
        } catch {
            self.phoneMounting = false
            lastActionMessage = "Failed to mount phone: \(error.localizedDescription)"
        }
    }

    private func scheduleAutoMount() {
        guard autoMountPhone, !phoneMounted, mountProcess?.isRunning != true else { return }
        autoMountTask?.cancel()
        autoMountTask = Task { [weak self] in
            // Wait for phone's svc 0 key exchange & file service to finish initializing after connect.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.autoMountPhone, self.status.connected, !self.phoneMounted else { return }
            self.appendLog("Auto-mounting ~/Phone…")
            self.mountPhone()
            // One retry if the phone's file server wasn't ready yet.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            if self.autoMountPhone && self.status.connected && !self.phoneMounted && self.mountProcess?.isRunning != true {
                self.appendLog("Retrying auto-mount of ~/Phone…")
                self.mountPhone()
            }
        }
    }

    func unmountPhone() {
        autoMountTask?.cancel()
        if let p = mountProcess, p.isRunning {
            p.terminate()
        }
        phoneMounted = false
        lastActionMessage = "Unmounted ~/Phone"
    }

    func revealPhoneInFinder() {
        NSWorkspace.shared.open(mountPointURL)
    }

    func openPhoneSubfolder(_ relativePath: String) {
        guard phoneMounted else {
            mountPhone(openInFinder: true)
            return
        }
        let target = mountPointURL.appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.open(target)
        } else {
            NSWorkspace.shared.open(mountPointURL)
        }
    }

    // MARK: - Share Hub (Send Files & Photos to Phone via fex)

    func chooseFilesToSend() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Send to Phone"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            sendFilesToPhone(panel.urls)
        }
    }

    func sendFilesToPhone(_ urls: [URL]) {
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        guard status.connected else {
            lastActionMessage = "Connect your phone before sending files"
            return
        }
        sendingFiles = true
        lastActionMessage = "Sending \(paths.count) file\(paths.count == 1 ? "" : "s") to phone…"
        Task {
            let resp = await sendJSON(["cmd": "send_files", "paths": paths])
            sendingFiles = false
            if let msg = resp?["message"] as? String {
                lastActionMessage = msg
            } else {
                lastActionMessage = "Could not send files to phone"
            }
        }
    }

    // MARK: - Instant Hotspot

    func toggleHotspot() {
        guard status.connected || hotspotActive else {
            lastActionMessage = "Connect your phone to start Instant Hotspot"
            return
        }
        let cmd = hotspotActive ? "hotspot_stop" : "hotspot_start"
        Task {
            if let resp = await sendJSON(["cmd": cmd]) {
                let ok = (resp["ok"] as? Bool) ?? false
                if ok {
                    hotspotActive.toggle()
                }
                if let msg = resp["message"] as? String {
                    lastActionMessage = msg
                }
            }
        }
    }

    func toggleShareFolder() {
        if sharingActive {
            stopSharingFolder()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Share with Phone"
        if panel.runModal() == .OK, let url = panel.url {
            startSharingFolder(url)
        }
    }

    func startSharingFolder(_ url: URL) {
        guard let bin = helperURL(named: "smartconnect-files") else {
            lastActionMessage = "smartconnect-files binary not found"
            return
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["serve", "--sharedir", url.path]
        var env = ProcessInfo.processInfo.environment
        env["XDG_RUNTIME_DIR"] = runtimeDir.path
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                for line in str.components(separatedBy: .newlines) where !line.isEmpty {
                    self?.appendLog("[share] \(line)")
                }
            }
        }
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.sharingActive = false
                self?.shareProcess = nil
            }
        }

        do {
            try proc.run()
            self.shareProcess = proc
            self.sharedFolderPath = url.path
            self.sharingActive = true
            lastActionMessage = "Sharing \(url.lastPathComponent) with phone"
        } catch {
            lastActionMessage = "Failed to share folder: \(error.localizedDescription)"
        }
    }

    func stopSharingFolder() {
        if let p = shareProcess, p.isRunning {
            p.terminate()
        }
        sharingActive = false
        lastActionMessage = "Stopped folder sharing"
    }

    // MARK: - Streaming Loops

    private func startSubscribeLoop() {
        let sockPath = self.socketPath
        subscribeTask = Task.detached(priority: .utility) { [weak self] in
            let decoder = JSONDecoder()
            while !Task.isCancelled {
                guard let fd = openUnixSocket(path: sockPath) else {
                    await MainActor.run { self?.daemonRunning = false }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                await MainActor.run {
                    self?.daemonRunning = true
                    Task { await self?.refreshMuted() }
                }
                _ = writeLine(fd: fd, line: "subscribe\n")
                for line in readLines(fd: fd) {
                    if Task.isCancelled { break }
                    if let data = line.data(using: .utf8),
                       let parsed = try? decoder.decode(PhoneStatus.self, from: data) {
                        await MainActor.run {
                            let wasConnected = self?.status.connected ?? false
                            self?.status = parsed
                            if parsed.paired && !parsed.connected && self?.hasAttemptedStartupConnect == false {
                                self?.hasAttemptedStartupConnect = true
                                Task { await self?.connectPhone() }
                            }
                            if parsed.connected && !wasConnected {
                                self?.daemonCrashCount = 0
                                self?.userManuallyDisconnected = false
                                self?.reconnectTask?.cancel()
                                self?.showPairingSheet = false
                                self?.lastDNDState = nil
                                Task { await self?.requestAppList() }
                                if self?.autoMountPhone == true && self?.phoneMounted == false {
                                    self?.scheduleAutoMount()
                                }
                            } else if !parsed.connected && wasConnected {
                                if self?.phoneMounted == true || self?.mountProcess?.isRunning == true {
                                    self?.unmountPhone()
                                }
                                if parsed.paired {
                                    self?.scheduleAutoReconnect(reason: "Connection dropped", delaySeconds: 4.0)
                                }
                            }
                            if let wp = parsed.wallpaperPath, FileManager.default.fileExists(atPath: wp), let self {
                                let dst = self.savedWallpaperURL
                                if (try? Data(contentsOf: URL(fileURLWithPath: wp))) != nil {
                                    try? FileManager.default.removeItem(at: dst)
                                    try? FileManager.default.copyItem(atPath: wp, toPath: dst.path)
                                    self.cachedWallpaperPath = dst.path
                                }
                            }
                            if let qr = parsed.pairingQr, !qr.isEmpty {
                                self?.pairingSVGPath = qr
                            }
                        }
                    }
                }
                Darwin.close(fd)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private func startWatchLoop() {
        let sockPath = self.socketPath
        watchTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let fd = openUnixSocket(path: sockPath) else {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                _ = writeLine(fd: fd, line: "{\"cmd\":\"watch\",\"services\":[17,204,-1]}\n")
                for line in readLines(fd: fd) {
                    if Task.isCancelled { break }
                    guard let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let service = obj["service"] as? Int,
                          let payload = obj["data"] as? [String: Any] else { continue }

                    if service == -1 {
                        await self?.handleLocalEvent(payload)
                    } else if service == 17 {
                        await self?.handleAppListFrame(payload)
                    } else if service == 204 {
                        await self?.handleSmsFrame(payload)
                    }
                }
                Darwin.close(fd)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func handleLocalEvent(_ payload: [String: Any]) {
        guard let kind = payload["event"] as? String else { return }
        switch kind {
        case "notification":
            let key = payload["key"] as? String ?? ""
            guard !key.isEmpty else { return }
            let parsedActions: [(id: String, title: String)] = (payload["actions"] as? [[String: Any]] ?? []).compactMap { a in
                let title = (a["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !title.isEmpty else { return nil }
                if let idNum = a["id"] as? Int {
                    return (id: "\(idNum)", title: title)
                } else if let idStr = a["id"] as? String, !idStr.isEmpty {
                    return (id: idStr, title: title)
                }
                return nil
            }
            let event = LocalNotificationEvent(
                key: key,
                service: payload["service"] as? Int ?? 5,
                app: payload["app"] as? String ?? "",
                pkg: payload["pkg"] as? String ?? "",
                title: payload["title"] as? String ?? "",
                body: payload["body"] as? String ?? "",
                kind: payload["kind"] as? Int ?? 0,
                isUpdate: payload["isUpdate"] as? Bool ?? false,
                replyable: payload["replyable"] as? Bool ?? false,
                actions: parsedActions,
                iconPath: payload["iconPath"] as? String
            )
            NotificationManager.shared.post(event: event)
        case "notification_removed":
            if let key = payload["key"] as? String {
                NotificationManager.shared.remove(key: key)
            }
        case "local_notification":
            let summary = payload["summary"] as? String ?? "Smart Connect"
            let body = payload["body"] as? String ?? ""
            NotificationManager.shared.postLocal(summary: summary, body: body)
        default:
            break
        }
    }

    private func handleSmsFrame(_ payload: [String: Any]) {
        guard let cmd = payload["cmd"] as? Int else { return }
        // cmd 6 = SEND_RESULT, 7 = MESSAGES_CHANGED, 11 = MESSAGES, 29 = MESSAGES_PLUS
        guard [6, 7, 11, 29].contains(cmd) else { return }
        // Debounce and read ONLY the daemon's local in-memory cache (never re-query the phone here).
        smsDebounceTask?.cancel()
        smsDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            if let state = await sendJSON(["cmd": "sms_state"]) {
                applySmsThreads(from: state)
            }
            if let openId = selectedSmsThreadId {
                await loadSmsThread(id: openId, cachedOnly: true)
            }
        }
    }

    private func handleAppListFrame(_ payload: [String: Any]) {
        let primary = (payload["apps"] as? [[String: Any]]) ?? (payload["appList"] as? [[String: Any]]) ?? []
        let work = (payload["wpApps"] as? [[String: Any]]) ?? []
        let list = primary + work
        guard !list.isEmpty else { return }
        let parsed: [PhoneApp] = list.compactMap { item in
            let pkg = item["pkg"] as? String ?? ""
            let name = item["name"] as? String ?? ""
            guard !pkg.isEmpty, !name.isEmpty else { return nil }
            return PhoneApp(
                pkg: pkg,
                name: name,
                cmp: item["cmp"] as? String ?? "",
                iconName: item["iconName"] as? String ?? "",
                userId: item["userId"] as? Int ?? 0
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !parsed.isEmpty {
            apps = parsed
        }
    }

    // MARK: - Low-level Unix Socket Helpers

    private func sendCommand(_ command: String) async -> [String: Any]? {
        let sockPath = self.socketPath
        return await Task.detached(priority: .userInitiated) {
            guard let fd = openUnixSocket(path: sockPath) else { return nil }
            defer { Darwin.close(fd) }
            guard writeLine(fd: fd, line: "\(command)\n"),
                  let reply = readSingleLine(fd: fd),
                  let data = reply.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return json
        }.value
    }

    private func sendJSON(_ dict: [String: Any]) async -> [String: Any]? {
        guard let raw = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: raw, encoding: .utf8) else { return nil }
        return await sendCommand(str)
    }
}

// MARK: - POSIX Unix Socket C Helpers

private func testSocketConnect(path: String) -> Bool {
    guard let fd = openUnixSocket(path: path) else { return false }
    Darwin.close(fd)
    return true
}

private func openUnixSocket(path: String) -> Int32? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard pathBytes.count <= maxLen else {
        Darwin.close(fd)
        return nil
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
            for (i, byte) in pathBytes.enumerated() {
                dst[i] = CChar(bitPattern: byte)
            }
            dst[pathBytes.count] = 0
        }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, len)
        }
    }
    if res != 0 {
        Darwin.close(fd)
        return nil
    }
    return fd
}

private func writeLine(fd: Int32, line: String) -> Bool {
    let bytes = Array(line.utf8)
    var sent = 0
    while sent < bytes.count {
        let n = bytes.withUnsafeBytes { buf in
            Darwin.write(fd, buf.baseAddress!.advanced(by: sent), bytes.count - sent)
        }
        if n <= 0 { return false }
        sent += n
    }
    return true
}

private func readSingleLine(fd: Int32) -> String? {
    var buffer = [UInt8]()
    var byte: UInt8 = 0
    while true {
        let n = Darwin.read(fd, &byte, 1)
        if n <= 0 { break }
        if byte == 0x0A { break }
        buffer.append(byte)
    }
    return buffer.isEmpty ? nil : String(bytes: buffer, encoding: .utf8)
}

private func readLines(fd: Int32) -> AnySequence<String> {
    return AnySequence {
        var leftover = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        return AnyIterator {
            while true {
                if let nl = leftover.firstIndex(of: 0x0A) {
                    let lineData = leftover.subdata(in: 0..<nl)
                    leftover.removeSubrange(0...nl)
                    if let str = String(data: lineData, encoding: .utf8) {
                        return str
                    }
                }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { return nil }
                leftover.append(contentsOf: chunk[0..<n])
            }
        }
    }
}
